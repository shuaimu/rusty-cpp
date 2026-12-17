struct D {
    id: i32,
}

impl Drop for D {
    fn drop(&mut self) {
        println!("{}", self.id);
    }
}

fn main() {
    let x = D { id: 1 };
    let y = x;
    println!("{}", x.id);
}
