struct D {
    id: i32,
}

impl Drop for D {
    fn drop(&mut self) {
        println!("{}", self.id);
    }
}

fn main() {
    let mut d = D { id: 0 };
    for i in 1..4 {
        let e = d;
        println!("{}", e.id + 100);
        d = D { id: i };
    }
    println!("{}", 200);
}
