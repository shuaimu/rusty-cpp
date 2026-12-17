struct D {
    id: i32,
}

impl Drop for D {
    fn drop(&mut self) {
        println!("{}", self.id);
    }
}

fn main() {
    for i in 0..3 {
        let a = D { id: i };
        if i == 1 {
            let b = D { id: 10 };
            continue;
        }
        println!("{}", 100);
    }
}
